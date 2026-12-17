# Using Norn 0.16

Build the local executable with `mix escript.build`. Use `./norn` in the checkout or put the executable on your PATH. You need Erlang/OTP 29 on the host. All commands also work through `mix norn` with Elixir 1.20.

## Check your setup offline

```sh
./norn doctor
./norn doctor --service
./norn doctor --session "$id" --json
```

Run `/doctor` in the terminal to check the current session. If a skill loads but the agent cannot create a file, look for **no workspace** or **create off**. Use `/workspace DIR` to choose a project, then `/permissions` to review access. **Auto** means Norn checks the arguments before deciding whether to ask. **Ask** means you review each distinct request. **Deny** means a policy or mode blocks the tool. Use `/tools` for the complete list.

The report checks program names on the runtime's PATH, storage directory modes and whether the default configuration loads. A missing optional program matters only for the features that use it. The service can have a different PATH from the terminal. Compare `doctor` with `doctor --service` after updating the executable. Add `--json` at the end for scripts.

These checks never start provider programs, request credentials, query a model, scan project files or reopen a closed session. The report excludes paths, key values, prompts and tool arguments. It cannot verify account access, program versions or the selected worker image.

## Run a single request

```sh
./norn models codex
export MODEL_ID='replace-with-a-listed-model'
./norn ask --provider codex --model "$MODEL_ID" "What is a supervisor?"
printf 'Summarize these notes.\nOne\nTwo\n' | ./norn ask --provider codex --model "$MODEL_ID"
./norn ask --stream --ephemeral --provider codex --model "$MODEL_ID" "Give me three ideas"
```

`ask` and `run` read one prompt from the arguments or all of stdin. They write the answer to stdout and exit nonzero on a failed run. Use `--stream` to see provisional output. A provider can still fail after emitting text. For scripts that require a complete answer, check the exit status and omit `--stream`.

## Interactive terminal

Run `./norn` in a terminal for a provider picker or `./norn tui --provider codex` for the model picker. Norn starts or reuses a local service. Press Ctrl-S before choosing a provider to join an existing session without creating a new one. The selected provider supplies its catalog. An unlisted `--model` opens the picker with a warning. If the catalog fails, use ← to choose another provider or retry. A listed ID still depends on account access and model capabilities. Scripts and `chat --plain` can supply IDs directly without catalog validation.

- **Compose** with Enter to send and Alt-Enter for a new line. Bracketed paste inserts text into the editor. Use Ctrl-A and Ctrl-E to jump, Ctrl-U to clear the text, ↑ and ↓ for recall, and PgUp and PgDn to read older output. Esc cancels a run or closes a picker. Ctrl-D exits.
- **Choose context** with `$` or `@` at the start of a word. Type to search, then press Enter or Tab to select. Repeat to add more. Choose an item again to remove it, press Backspace on an empty draft to remove the last choice or use `/clear`. Type `$$` or `@@` for a literal symbol.
- **Keep an unfinished message** while you work. Ctrl-K opens commands in a separate editor. Enter runs the command and Esc returns to your draft. The draft keeps its cursor and selections. Text pasted in the message editor stays a prompt, even when it starts with `/run` or `/quit`.
- **Choose skills** from the session's index. The preview marks automatic matches. An explicit choice replaces the automatic match for this turn and combines with any skills already pinned via `--skill`. The model can request a declared [linked skill or asset](#installed-skills).
- **Attach files** from `--workspace DIR`. Without a workspace, `@` offers read access to the current directory. The picker lists up to 5,000 paths, skipping symlinks, `.git`, `node_modules`, `_build`, `deps`, `.venv` and `.cache`. Select up to 12 UTF-8 text files of at most 256 KiB each. The context budget still applies. For binary documents use the document tools.
- **Review access** before sending. A selected file goes through the same `read_file` policy and environment as a tool call. If any read fails or is denied, the turn stops before inference. The provider receives file contents as user data. The attachment step retains paths in history. Model answers and separate tool calls can still record contents. Use `--ephemeral` to disable local journals.
- **Switch models** with `/model` or Ctrl-P. A different model opens a fresh conversation in the same environment. This keeps existing messages with their original provider. Use `/sessions` to return, `/new` to start fresh or `/branch` to copy the conversation with its grants. `/quit` detaches from the service. An ephemeral terminal owns its own runtime and closes it on exit.

The full-screen client uses OTP terminal input and ANSI output. Set `NO_COLOR=1` to turn off styling. `chat` falls back to the line interface for redirected input or output and dumb terminals. The line interface retains `/skills`, `/new PROVIDER MODEL` and `/cancel`. Use `./norn help` for CLI options.

Elixir clients can supply the same one-turn selections with `Norn.submit(id, "Review the draft", skills: ["editor"], files: ["draft.md"])`. Supply indexed names and workspace-relative paths. Attach first with `Norn.attach(id)` to receive events and approval requests.

### Find a conversation

Use **Ctrl-S** or `/sessions` in the terminal, or **Sessions** in Yggdrasil. Search by workspace, name, first prompt, model, status or ID. The terminal puts the current chat first, followed by sessions waiting for approval and those in the current directory. Switching across directories attaches to the existing session with its live permissions and working directory. Your shell stays where it was. Ctrl-S works during approval and leaves the request pending. Use `/rename Project brief` to make a conversation easier to find.

`./norn resume` and `/resume` search live conversations and up to 100 recent saved entries from each store. Use `./norn resume ID` for a known ID. In the browser choose **Sessions → Saved conversations** for earlier work.

- **Live** attaches to the original session, with its jobs, pending approvals and permissions.
- **Saved service chat** reopens the original ID with recorded usage and any paused queue. It starts without tools or a workspace. Choose **Workspace and access** in the browser or `/permissions` in the terminal.
- **Local history** copies completed messages into a new service journal with the saved model and budget settings. Usage starts over. The original journal stays intact. Queued work and permissions stay behind.

Use `/archive` or **Actions → Archive** to put away an idle service conversation. This detaches all its clients, releases its workspace lease and discards in-memory approvals and undo records. Active turns, waiting messages, running jobs and live workspace forks prevent archiving. Archiving preserves files and the journal.

### Revisit a prompt or switch models

Press **Ctrl-R** or use `/history` to search the current page of completed prompts. Choose Earlier to go back another page. A correction belongs to its original turn. Choose a prompt and select one of the following actions.

| Action | Effect |
| --- | --- |
| Recall or Insert | Copy the prompt text to the editor without sending it. Recheck attachments and skill selections. |
| Revise | Branch immediately before that turn and load the prompt as a draft. |
| Branch | Copy the conversation through the selected answer. |
| Handoff | Choose a provider and model for a new chat with dialogue through that turn. |

Revise and Branch share the current workspace and permissions. Neither rewinds files. Use `/changes` to review an edit or `/fork DIR` for a workspace copy. Recall and Revise stay unavailable for a clipped prompt. Type `//` at the start of a prompt to send a literal leading slash.

Use `/handoff` for the whole conversation. The confirmation defaults to Cancel and fixes the last turn to copy, even if another client adds messages during model selection. A handoff copies user and assistant text into a separate session with fresh usage accounting. It leaves system instructions, tool calls and results, skills, workspace access, memory settings, pending actions and jobs behind. Existing policy denials remain in force if you choose new permissions.

**Review the text before changing providers.** Messages can contain private information, quoted file contents and attachment paths. Handoff sends no prompt. Your next prompt shares the copied dialogue with the chosen provider, subject to the context budget. Ordinary `/model` and `/provider` choices still start fresh conversations.

~~~sh
./norn handoff "$id" PROVIDER MODEL --turn 3
~~~

The SDK equivalent is `Norn.handoff(id, provider, model, turn: 3)`. Omit the turn to copy all completed dialogue. Use `Norn.transcript(id, nil, :prompts)` to retrieve a page of numbered prompts.

## Steer a run or queue a follow-up

Keep typing while the agent works. **Enter** adds a separate turn, including the selected files and skills. **Tab** sends a plain-text correction to the active turn. Use `/queue` to inspect, withdraw or edit waiting messages. An approval gets its own picker and leaves your draft intact. Switching conversations keeps a separate draft for each in this terminal.

For example, steer a review with “Use the 2025 figures instead.” Then queue “Write a one-page summary” and attach a template. A new correction dismisses a pending approval and supersedes proposed tools that have yet to pass their permission checks. An operation already dispatched can still finish.

Norn applies corrections in order at the next model step. Codex receives [turn/steer](https://developers.openai.com/codex/app-server/) for the exact active turn. If a turn finishes before consuming a correction, it becomes a separate turn ahead of regular follow-ups. A separate turn can incur additional provider usage. Cancellation, failure or journal recovery pauses waiting messages until you explicitly resume them.

~~~sh
run=$(./norn submit --session "$id" "Compare the two drafts")
./norn steer --session "$id" --run-id "$run" "Use the 2025 figures instead"
./norn enqueue --session "$id" --file template.md "Write a one-page summary"
./norn queue "$id"
./norn queue "$id" pause
./norn queue "$id" resume
~~~

Pass the ID returned by enqueue to `./norn queue "$id" remove ITEM` or use `./norn queue "$id" clear` for all pending messages. An explicit pause holds future follow-ups even if the queue is empty. It survives editing and service recovery. Resume or clear the queue to release the hold. Direct SDK submissions and active-turn steering remain available. The session accepts up to 16 pending messages and 128 KiB of encoded queue data. Waiting messages retain skill names and paths. They use the grants, file contents and budgets available when dispatched. A missing grant pauses the queue. A checkpoint or branch contains only completed turns.

~~~elixir
{:ok, snapshot, handle} = Norn.Client.subscribe(endpoint, id)
{:ok, run} = Norn.Client.command(endpoint, id, "submit", %{"prompt" => "Compare drafts"})
{:ok, _} = Norn.Client.command(endpoint, id, "steer", %{"prompt" => "Use 2025", "run" => run})
{:ok, _} = Norn.Client.command(endpoint, id, "enqueue", %{"prompt" => "Summarize"})
# Receive {:norn, id, run_id, event} for this turn and later ones.
Norn.Client.unsubscribe(handle)
~~~

The session owns pending work. A subscriber gets a snapshot and an ordered event stream starting at that snapshot. Watch `handle.ref` for a process DOWN message. Direct Elixir callers can use `Norn.steer/3`, `Norn.enqueue/3`, `Norn.queue/1`, `Norn.dequeue/2`, `Norn.pause_queue/1`, `Norn.resume_queue/1` and `Norn.clear_queue/1`. Supplying a run ID to steer or cancel protects a shared session against stale input.

## Memory

Memory is opt-in. Use `/memory` to inspect local notes, enable recall or turn it off. Use `--memory` to enable it at launch. The selection follows the session's grants when opening another model. An enabled provider receives notes at the next prompt. Turning recall off prevents future loading. Ephemeral sessions disable memory.

```text
/remember global units Use metric measurements
/remember project verify Run mix test before handing off
/forget project verify
```

The same notes can be managed offline. Project operations require an existing workspace.

```sh
./norn memory put global units "Use metric measurements"
./norn memory put project verify "Run mix test" --workspace .
./norn memory list --workspace .
./norn memory forget project verify --workspace .
```

Each note lives in a private Markdown file under `$NORN_HOME/memory/global/` or `$NORN_HOME/memory/project-<sha256>/`. The hash uses the expanded workspace path. Sessions in one directory share project notes, while copies and moved projects have separate keys. Keep the runtime directory outside workspaces. Each scope holds up to 32 notes of 2,048 bytes each. Saving an existing key replaces it.

Each turn includes up to 12 notes ordered by key, reserving space for both scopes. They are supplied as user data, with project preferences taking precedence over global ones. `memory_search` can retrieve more by substring. Model calls to `memory_write` and `memory_forget` require approval and are denied in Read mode. Direct user commands manage the files locally. Automatic recall omits the injected text from the saved user message. Tool calls and model replies can still include notes. Forgetting a note leaves old journals, checkpoints and provider copies intact. Avoid storing secrets.

## Share a running conversation

The full-screen terminal, Yggdrasil and background submissions use the same service by default. Start any of them first. For example, start a task in one shell, open `./norn yggdrasil` in a second and use Ctrl-S in the terminal to join it.

```sh
./norn submit --provider codex --model "$MODEL_ID" --mode read --workspace . "Review the README"
```

The command prints JSON with the new `session` and `run` IDs. Use `--name` for a searchable title. Supply `--session ID` to submit to an existing session and print just the run ID. For scripts that need a session before the first prompt, `session new` also starts the service.

```sh
id=$(./norn session new --name research --provider codex --model "$MODEL_ID")
./norn submit --session "$id" "Suggest three ways to compare two drafts"
./norn sessions
./norn watch "$id"
./norn ask --session "$id" "Which one should I try first?"
./norn tui --session "$id"
```

Ctrl-D or `/quit` detaches the TUI. Reconnect with the same command to view completed turns and follow an active run. If an approval is pending, Norn reopens the same decision and handles the request ID for you. Esc cancels the current run. A standalone `--ephemeral` terminal exits with its local runtime. For line input use `./norn session attach "$id"`. It displays the transcript, follows a running turn and accepts new prompts. `/quit` leaves that client. `watch` follows a single run. If a turn is already running, the session reports `busy`. Use `./norn cancel "$id"` from another terminal to interrupt it.

```sh
./norn session info "$id"
./norn logs "$id" --follow
./norn stats "$id"
./norn session branch "$id" --name alternative --turn 1
./norn session close "$id"
./norn stop
```

`logs --follow` keeps running until you interrupt the client. `stats` shows tool counts, failures, elapsed time and usage. A branch copies whole turns and shares the live environment. Turn zero retains system instructions. Branching also works without a workspace.

Use `./norn start` to start the service without opening a client. `./norn status` reports its process ID, version and live session count. The foreground version of `start` is `serve`. The service uses a private Unix socket at `$NORN_HOME/norn.sock` and inherits the account and environment of the process that started it. Any program running as that OS user with access to the socket can operate the runtime. Keep the socket local. Stop and restart the service after upgrading.

### Yggdrasil and the session graph

Run **`./norn yggdrasil`**. It starts or reuses the same service as the terminal and opens a private, interactive browser window. The service itself has no HTTP listener. No initial session is required.

```sh
./norn yggdrasil            # Start or join the service and open your browser
./norn tree                 # Short spelling
./norn yggdrasil --no-open  # Print the private link for manual opening
./norn yggdrasil --demo     # Disposable workspaces and a scripted model
./norn graph                # Limited JSON snapshot of the live service
```

From a TUI, `/tree` opens the same control center with the current session selected. At the initial provider picker you can type `/tree` or select Yggdrasil before choosing a model. Use `/tree link` if the browser does not open. `/tree stop` or leaving that terminal closes its HTTP listener. In an ephemeral TUI, `/tree` is scoped to that private process. The old `--open`, `--control` and `/tree control` spellings are accepted for compatibility.

**Keep each link private.** It grants control of every live session in scope, including sessions started later. The holder can read private conversations, create sessions, open saved chats, change permissions, send paid requests and authorize real host commands. Use a trusted browser on your computer. To revoke a link started from the shell, press Enter in the terminal that printed it. Closing a tab leaves the link active. Stopping a listener leaves service conversations running.

The demo works without a service or credentials. **Map study** has a pending edit in a fork and a follow-up in its queue. **Copy edit** branches from **Field notes** and shares its files. **Index** shares those files with an independent conversation. Once **Field notes** is ready, send `Send a raven` to run a tool-free scout or `Save a note` to trigger a new edit. Demo prompts and edits use a private temporary directory, removed on normal exit.

Use the arrow keys or select a lantern to move between sessions. Drag to rotate the tree. **List** groups all sessions by environment and works without WebGL. The tree displays up to eight sessions at a time, four on narrow screens. A thread connects related sessions on the same page. A fork that has merged files sends light back towards its parent. A multicoloured thread marks a model handoff. A raven marks an active `delegate` tool call. Independent team jobs have no such link. The viewer respects reduced motion and has a pause button.

**Saga** shows the active turn, queued messages and up to 160 recent journal events. Replay and seeking work on this frozen window. Live work continues, controls are disabled during replay, and no tool is re-executed. Ephemeral sessions have no recorded timeline.

**New session** offers provider, model, workspace, access level, container engine, Auto or Ask, and optional name and memory. The default directory is the current session's workspace or the launch directory. A configured workspace can replace the launch directory. The client resolves relative configuration paths in the directory you launched it from. File attachments are always relative to the session workspace.

Enter a new path and select **Create the last folder if missing** to start a project in a new directory. Its parent must already exist. Leaving the box clear requires an existing folder.

A provider may contact its model catalogue when you open the model picker. Select Chat for a conversation without workspace tools. Read access is a session permission, independent of the client.

- **Chat** sends an idle prompt. Use `$` for skills, `@` for files and Shift+Enter for a newline. Each client keeps unsent drafts locally while you switch sessions. If a second client archives a chat, resuming it in the same browser tab recovers its unsent text. Choose attachments again after restoring workspace permissions. Closing or reloading the tab discards its drafts. During a turn, choose Queue or Steer. Steering away from a pending approval denies it. Stop targets the displayed run. Saga can edit, pause, resume or remove queued work. Select New messages to return to the latest reply after scrolling up. Expand the conversation next to Actions for extra room. Esc restores the split view.
- **Actions** opens with Ctrl-K or `/` in an empty composer. Search by TUI command or plain text. Ctrl-P changes model in a fresh session. Ctrl-R opens prompt history for recall, revision, branching and handoff. Use **Workspace and access** for permissions, **Approvals** for Auto and Ask, and **Memory** to manage notes. Enabling memory permits global and project notes to be sent to the selected provider.
- **Overview** shows relationships, the workspace and reported usage. Partial totals mean some reports lacked the measurement. **Background jobs** shows output and lets you stop a command. **Review changes** lets you inspect and undo recorded text edits.
- **Review** shows the exact request and a diff where available. Allow once, Deny and session or folder grants apply to the displayed request ID. A decision in another client invalidates it. The session owns tool policy and permission checks.
- **Branch** copies the conversation through a completed turn and keeps the live environment. **Fork workspace** copies current files to a new folder, preserving the backend. The default destination is under the system temporary directory. The copy can outlast the browser and session. Use **Workspaces** to switch, compare files and merge one selected text file with the parent.

The browser server binds a random port on `127.0.0.1` and embeds the web assets. The launch secret is removed from the address bar and retained in tab storage for reloads. API and event stream requests require the exact local host, browser origin and secret. The selected conversation gets a live subscription with bounded tool previews. The directory also refreshes independently, including when no session is selected or all four stream slots are occupied.

#### Use the graph in an Elixir client

```elixir
{:ok, rows} = Norn.Client.graph(:local, id)
{:ok, page} = Norn.Client.live(:local, id, "timeline")
{:ok, newer} = Norn.Client.live(:local, id, "timeline", %{"cursor" => page.cursor})
endpoint = Norn.Client.service()
{:ok, service_rows} = Norn.Client.graph(endpoint)
{:ok, private_rows} = Norn.Client.directory(endpoint)
{:ok, earlier} = Norn.Client.saved(endpoint, nil)
```

`Norn.Client.directory/2` includes private workspace paths and titles inferred from first prompts. The smaller `graph` projection excludes them. Pass `activity: true` and `live_only: true` to `Norn.Client.subscribe/3` to follow a live conversation and refresh the directory on `:sessions_changed` without reopening an archived chat.

`Norn.graph(store: dir)` returns a list in live registration order. Omitting the store selects ephemeral sessions. A local client can give `graph/2` a live anchor ID to select its store. The service uses its own store. `Client.live/4` prevents implicit recovery of a session that closed since discovery. The ordinary client protocol continues to support recovery.

`parent` and `relation` describe conversation ancestry. A parent can be inactive. Older journals can have an `unknown` relation. Equal non-null `workspace` IDs mean one live environment owner. Two independently opened environments can point at the same path. A parent link grants no file access or merge permission. Recovery restores lineage and merge counts without reattaching files. Timeline cursors follow complete JSONL records. The `omitted` count reports earlier events outside the returned window.

### Storage and recovery

The default Linux runtime directory is `~/.local/share/norn/runtime`, subject to XDG settings. Override it with an absolute `NORN_HOME` shared by your clients. Use a private directory with mode `0700` outside the workspace. The runtime stores plaintext JSONL files with mode `0600`. They can contain instructions, prompts, file contents, actions and replies. Provider credentials and temporary response blocks are excluded from the stored configuration. Anything you put into a prompt or tool result can still appear in a journal.

- Service sessions live in `sessions/`. Restart the service and use the original ID. First access restores history, recorded usage and limits. An unfinished turn is marked interrupted. Review tool records and the workspace before retrying. A recorded start without a result means the outcome is unknown. No model call or action is replayed.
- Recovery starts with no tools or workspace. To grant them again, use `./norn session open "$id" --workspace /path/to/project` before attaching. Close an already loaded session first. Closing the last client leaves the session live. The first session determines workspace lifetime. Managed workspaces stay open until their last session exits, including any SDK readers. A workspace first used by a manually managed SDK session stays open until its owner calls `Norn.close_environment/1`. Files remain.
- Standalone foreground `ask`, `run` and line-mode `chat` store independent journals in `history/`. The same directory can contain older terminal journals. List them with `./norn history` and inspect one with `./norn history ID`. Export a checkpoint using `./norn history export ID /private/path/copy.norn.json`, then use `--resume /private/path/copy.norn.json` with fresh model and tool settings. Team jobs and SDK sessions are in memory unless an SDK caller supplies `store:`.
- For a sensitive conversation, start `./norn tui --ephemeral` or pass `--ephemeral` to `ask` or `chat`. The interactive client shows **History off**. This disables the local journal and persistent memory. Providers still receive the request, tools can still write files, and explicit checkpoint exports still persist. The service requires journals for recovery.
- The SDK exposes `Norn.recover(id, store: dir)`, `Norn.branch(id, turn: n)`, `Norn.Journal.events(dir, id)` and `Norn.Journal.stats(dir, id)`. Use one runtime per store. Custom providers must be available when reopening. An explicit model tuple may be supplied again.
- Full logs remain on disk until removed. Keep private backups, and stop the runtime before removing journals. Recovery scans complete records and keeps the restored transcript in memory. Listings and statistics skip building full transcripts.

Use `Norn.Journal.reduce(store, id, acc, fun)` to process complete records in order. The callback takes an event and the current accumulator. Pass the returned byte cursor back as the fifth argument to read new entries from the same file. A partial final line stays unread until complete. `logs --follow` uses the same cursor.

### Clean up local history

Norn keeps journals until you choose to remove them. Preview closed local journals last modified more than 30 days ago with the first command. The second command permanently deletes eligible files.

```sh
./norn history prune --days 30
./norn history prune --days 30 --apply
```

Use a positive whole number of days. Each invocation checks the current files again. The JSON report contains `applied`, journal `ids`, total `bytes` and a `skipped` count. It omits titles, prompts and file contents. The Elixir equivalents are `Norn.Journal.Retention.prune(30)` and `Norn.Journal.Retention.prune(30, true)`.

Cleanup scans only private standalone journals in `history/`. It requires a clean close record introduced in 0.13. It skips live sessions, an interrupted final turn, unfinished queues and jobs, incomplete files, links and older journals without that record. Service sessions, saved memory, exported checkpoints and workspace files are outside its scope. Review legacy files separately with the runtime stopped.

### Client protocol

The runtime owns the session state. Clients send commands and display snapshots and events. The Elixir API supports both an embedded runtime and a same-user service.

~~~elixir
# Use :local for a session in this BEAM instance.
endpoint = {:socket, Norn.Journal.root()}
{:ok, snapshot} = Norn.Client.command(endpoint, id, "info")
{:ok, subscription} = Norn.Client.submit(endpoint, id, %{
  "prompt" => "Summarize this file",
  "files" => ["draft.md"],
  "skills" => []
})
# Receive {:norn, id, subscription, event} until {:finished, result}.
# To leave early, call Norn.Client.detach(endpoint, id, subscription).
~~~

The socket and embedded clients use the same [command handlers](lib/norn/runtime.ex). An operation that changes the active session returns its ID. Use that ID for subsequent calls.

For a lazy Elixir stream, use `Norn.Client.events(:local, id)` or `Norn.Client.events(Norn.Client.service(), id)`. Enumeration starts a supervised observer. You get a snapshot, live events across turns, and finally `:closed` or `{:error, reason}`. The default snapshot skips completed history. Use `history: :recent` to include recent dialogue.

~~~elixir
Norn.Client.events(endpoint, id)
|> Enum.reduce_while(nil, fn
  {:snapshot, info}, _ -> {:cont, info.active}
  {:event, run, {:finished, result}}, _ -> {:halt, {run, result}}
  {:event, _, _}, active -> {:cont, active}
  terminal, _ -> {:halt, terminal}
end)
~~~

This example waits for the next completed turn. A separate client can submit it. Halting enumeration detaches only this observer. Its buffer holds 512 events or 4 MiB. If it falls behind, the stream returns `{:error, :consumer_lag}`. Subscribe again for a fresh snapshot. For an offline example with two queued turns and a supervised team, run `MIX_ENV=core mix run examples/events.exs`.

`./norn events ID` writes one JSON object per line until the session closes. The first object is a snapshot. Subsequent events include a type and the run ID when applicable. **Live events can include prompts, tool arguments, outputs and approval IDs.** Keep streams and any redirected files private.

For long conversations, call `Norn.Client.subscribe(endpoint, id, history: :recent)`. You get up to 160 dialogue messages and 256 KiB of message text without tool bodies or system instructions. Individual messages over 128 KiB show a marked excerpt. The source history stays intact. Use `snapshot.history_window.before` to fetch the previous page with `Norn.transcript(id, cursor)` until the cursor is nil. Cursors remain valid as new turns arrive. Select `history: :none` for a status check or omit the option for the full transcript.

Use `./norn session info ID --recent`, `./norn transcript ID` and `./norn transcript ID BEFORE` for bounded CLI queries. The terminal fetches recent dialogue on attach. Scroll with PgUp or use `/earlier` to load earlier pages. Move between lines of a multiline draft with ↑ and ↓. Use Ctrl-← and Ctrl-→ to move by word.

An active snapshot includes elapsed milliseconds, model steps, tool counts, eight recent tool outcomes, the latest progress update and up to 64 KiB of provisional response text. Earlier streaming text may be clipped. The final answer replaces it. Provisional text stays in the live session.

| Operation | Request fields and result |
|---|---|
| info, sessions, children | Session snapshot with effective permissions, live conversations or direct forks |
| doctor | Offline runtime checks. Include a live session ID for workspace, skill and permission summaries. |
| providers, models | No session needed. List registered names or pass provider to look up its model IDs on this runtime. |
| context | Last working transcript size, session limits, provider and usage without message contents |
| saved, resume, rename | Browse saved history, reopen a target ID or set a name of up to 80 characters |
| archive | Close an idle service session and keep its journal |
| subscribe | Snapshot followed by session events across multiple turns, including finished, queue and steered |
| transcript | Optional before cursor. Returns a dialogue page with source turn numbers and a cursor for earlier messages. |
| proposal, edits, edit, undo | Preview a pending request or review recent text changes. Pass request for a proposal or edit for a recorded change. |
| enqueue, steer | Prompt with optional files and skills for enqueue or an optional target run for steer |
| queue, pause_queue, resume_queue, clear_queue, dequeue | Inspect or control pending turns. Pass item to dequeue. |
| invoke | Supply a registered tool name and an arguments object. Returns a run ID. The usual policy and approval checks apply. |
| start_job, jobs, job, stop_job | Request a command, list jobs, inspect one or stop one. Pass job for its ID and optionally wait_ms for a status read. |
| permissions | Pass mode and optionally workspace. Returns the selected session ID. Changing directories starts a new conversation after the initial workspace grant. |
| files | Workspace-relative choices for attachments |
| memory, notes, remember, forget | Toggle recall with enabled, list notes, save scope/key/text or remove scope/key |
| new_session, branch, fork | Supply provider and model for a fresh conversation, an optional turn for a branch or into for a directory copy |
| handoff | Copy dialogue only into a new chat. Pass provider, model and an optional turn number. |
| diff, merge | Pass child from the parent or use the child as the session ID. Merge requires paths and the live parent's current write grants. |
| submit, ask | Pass prompt and optional arrays of indexed skill names in skills and workspace-relative paths in files |
| watch, allow, deny, always, grant, cancel | Follow an active run, resolve a pending request by ID or stop a run |
| approvals | Set `mode` to `auto`, `ask` or `reset`. Settings changes notify all connected clients. |

On the CLI, repeat --skill NAME and --file PATH with ask or submit and --session ID. Selections apply to one turn. The service validates them before starting inference.

Each streamed event carries a type and run ID. Events include selected skills and files, note counts, model progress, text deltas, tool starts and results, approvals and their resolution, usage and context compaction. The final response carries the answer or error. A late watcher gets a pending approval plus subsequent events. Earlier deltas are not replayed. Use the transcript and journal for prior activity.


Use a local stream socket. Send one UTF-8 JSON object followed by a newline per connection. Messages are limited to 8 MiB. A response can contain multiple `event` lines followed by a final `ok` or `error` line. The socket transport is in [server.ex](lib/norn/server.ex). A small Python client can list sessions.

```python
import json, os, socket

root = os.environ.get("NORN_HOME", os.path.expanduser("~/.local/share/norn/runtime"))
with socket.socket(socket.AF_UNIX) as client:
    client.connect(os.path.join(root, "norn.sock"))
    client.sendall(b'{"op":"list"}\n')
    for line in client.makefile():
        print(json.loads(line))
```

## Background commands

Type `/run mix test` in Agent or Isolated mode. Norn shows the exact command and execution environment. Select Yes with **Y** and press Enter to launch once. **A** then Enter remembers that exact command and timeout for this live session. This shortcut uses a direct tool action, so starting it takes no model call. You can also ask a model to propose a job.

Open `/jobs` to filter by command, status or ID. Select a job to follow its output. PgUp pauses following, `r` refreshes and `x` opens a stop confirmation. Esc returns to the list. Other turns can run while a job is active. Stop jobs before changing the session's grants. A separate session sharing the directory can see changed files, but only the owning session can read or stop its jobs.

| Mode | Where a job runs |
|---|---|
| Agent | Host Bash in your workspace, with your OS permissions and access outside the workspace |
| Isolated | A separate Docker or Podman container with the same writable directory and no external network, running /bin/sh |

Background commands need Python 3 on a POSIX host. The [port adapter](priv/job.py) manages the OS process group. A [supervised Elixir worker](lib/norn/job.ex) owns the deadline, bounded output, cancellation and lifecycle of each job. The job can modify files concurrently with other actions. Use a separate workspace fork when needed. A program that leaves its process group may outlive a host job. Cancellation cannot undo writes.

The default limit is five minutes with a maximum of 30 minutes. Each session holds four running jobs and 16 recent results. The worker keeps the latest 64 KiB of combined output. Logs can contain secrets. Command arguments, job metadata and explicitly requested tool results may enter the plaintext journal. Service jobs outlive disconnected clients. Closing the session or runtime ends them. Recovery keeps status summaries, marks unfinished jobs interrupted and never restarts them.

~~~sh
./norn job start "$id" 'mix test'
./norn session info "$id"   # Review the approval and request ID.
./norn allow "$id" REQUEST_ID
./norn jobs "$id"
./norn job show "$id" JOB_ID
./norn job stop "$id" JOB_ID
~~~

From Elixir, subscribe before `Norn.invoke(id, "start_job", %{"command" => "mix test"})` or use `start_container_job` in Isolated mode. Resolve the normal approval with `Norn.decide/3`. A job event includes the job ID and status. Use `Norn.jobs/1`, `Norn.job/3` or `Norn.stop_job/2`. Waiting for a status update for up to 10,000 ms blocks only the caller. Models can use list_jobs, job_output and stop_job. Model requests to stop a job require approval.

For any available tool, `./norn tool "$id" read_file '{"path":"README.md"}'` starts a single action and returns its run ID. Use `./norn watch "$id"` for the result. Direct actions follow session policy and are recorded separately from conversation messages. They can still have side effects.

## Review and undo a text edit

When a replacement or patch needs review, press **Tab** to switch to a diff with nearby lines if the session has an unconditional read grant. Press Tab again to see the exact request. Switching views returns the selection to No. If another session changes the file while you review it, Norn rejects that edit and keeps the current file.

Use **`/changes`** to search recent edits by path. Select one to see what changed. Press **u** to open a confirmation with **Keep** selected. To undo, choose **Undo** and press Enter. Norn restores the previous text or removes a newly created file. It checks the current permissions and compares the entire file with the recorded result first. A missing or changed file or a symlink blocks the operation. Undo leaves parent directories in place.

The service also accepts explicit review commands. Use the IDs returned by the approval request and change list.

~~~sh
./norn proposal "$id" REQUEST_ID
./norn changes "$id"
./norn changes "$id" EDIT_ID
./norn undo "$id" EDIT_ID
~~~

The Elixir API exposes `Norn.proposal/2`, `Norn.edits/1`, `Norn.edit/2` and `Norn.undo/2`. Undo is a client action while the session is idle. Providers cannot call it. Diffs are bounded previews. The checks and restore use the full bytes.

Each live session keeps up to 16 edits and 4 MiB of before and after text in memory. This covers `create_file`, `replace_text` and `apply_patch` with the built-in tools and an unconditional `read_file` grant. With restricted reads, Norn skips the snapshot and the extra approval-time comparison. A branch, checkpoint or recovered session gets no undo history. The journal records edit metadata. Normal tool arguments and outputs can still contain file text.

Shell commands, generated documents, imports from forks and external editors are outside this history. Like a fork import, a user-requested undo works directly on the workspace directory, including the original writable container mount. Operations through one environment are serialized. Avoid concurrent external writers during a restore. Norn cannot lock out independent OS processes.

## Share or isolate files

Run `./norn doctor` to check the default engine and installed programs. Build the [worker](README.md#container-engines-on-linux) in the engine you plan to use. Podman is the default. To use Docker, set `"container_engine": "docker"` in the `defaults` object in `config.json`. A profile or `--container-engine podman` can override that preference. In the TUI, type `docker` or `podman` in the permissions picker to select an engine for that workspace.

Opening an isolated environment starts one `norn-worker-…` container immediately. Check `/doctor` for its exact name. It stays alive while the environment is open, even between turns. The model runs on the host. Each background command runs in a separate `norn-job-…` container. Run `docker ps --filter name=norn-` or `podman ps --filter name=norn-` as the same user to see the matching workers.

Two service conversations opened on the same expanded directory with the same backend share its serialized workspace operations. Each keeps independent permissions, approvals and history. A different backend requires another directory or an isolated copy. Sharing keeps the original worker. A fork inherits the engine unless you supply `--docker` or `--podman` on `session fork`. Changing the default leaves existing sessions alone. Workers run without external networking, with a read-only root filesystem, dropped capabilities and a writable workspace. Use a local engine on the same machine as the runtime. Docker uses the caller's numeric UID and GID. User namespace remapping can change access to the bind mount.

```sh
editor=$(./norn session new --provider codex --model "$MODEL_ID" --workspace "$PWD" --write --approve)
reader=$(./norn session new --provider codex --model "$MODEL_ID" --share "$editor")
child=$(./norn session fork "$editor" /path/to/new-directory --podman)
./norn session diff "$child"
./norn session merge "$child" lib/example.ex notes.md
```

The editor and reader have independent histories and grants. They see each other's file changes. A fork gets its own copy, including dotfiles and ignored files. Choose a trusted directory free of secrets. Each engine requires its own [worker image](README.md#container-engines-on-linux). The worker has no external network and the selected directory is mounted read-write. `--shell` grants a shell inside that container, including file writes even without `--write`. Codex and trusted host extensions run on the host.

Only a live fork with its parent environment available supports `diff` and `merge`. The service keeps hashes of the initial text files in memory. `diff` previews the first 500 lines and limits each preview to 2,048 characters. Inspect full files before merging. Explicitly selected new and modified UTF-8 files up to 256 KiB can be applied if the parent still matches the baseline. A conflict blocks the selection. Binary files, deletions, and automatic conflict resolution are outside this operation. Each replacement is atomic individually. An I/O failure midway through a batch can leave earlier files applied.

### Child workspaces

Type `/fork /path/to/new-directory` to copy the current workspace and conversation. Switch back with `/environments`. From the parent, use `/diff` to select a live child and `/merge CHILD_ID relative/path` to import one reviewed file. The source stays unchanged until you merge. A branch shares its workspace and appears in `/sessions`.

In Agent and Isolated modes, the model can request `create_environment`. Approval creates an idle copy in a private temporary directory with the same backend and system instructions. The tool copies no prior turns, launches no extra inference and cannot merge files. It allows up to eight direct live children. `list_environments` returns their IDs, names, backends and status. `environment_diff` exposes change previews for direct children only. In the SDK use `Norn.children(id)` or `Norn.Tools.Family.describe(id)`.

Workspace copies drop host Bash, named host programs, MCP and the parent project's skill index. Local copies separate file edits, but share the host OS. Temporary directories can remain after exit. Move important work to a durable location. The live parent link and merge baseline last for this runtime only.

## Tools and permissions

The default TUI offers the current directory after model selection. Select Directory to enter a different path. Confirming can create a missing final directory under an existing parent. Use `/permissions` while idle to change tools without losing the conversation. Switching to another directory starts a new conversation. `/tools` lists base tools and their effective approval rules. Already-sent context stays in the transcript when you reduce permissions.

- `--mode chat` disables workspace tools and memory. `--mode read --workspace .` grants read tools. `glob` supports `*`, `?` and recursive `**` in relative paths, with up to 500 results.
- `--mode agent --workspace .` grants project edits and host Bash. Bash starts in the workspace with your OS privileges and can reach other files and the network. GNU timeout limits it to 15 seconds and Norn captures up to 64 KiB.
- `--mode isolated --workspace DIR` mounts that directory read-write in the [container worker](README.md#container-engines-on-linux). Changing a live local workspace to Isolated creates a temporary container fork instead. The parent keeps the original. Use `/environments` to return.

### Tool approvals

**Auto** is the default. It evaluates the specific request against the session’s existing grants. Use `/auto` to choose **Ask** for every tool or **Reset** to clear all remembered decisions. The shortcuts are `/auto on`, `/auto off` and `/auto reset`. The header shows the active setting. Set `--no-auto` or `--approve` to start in Ask. An explicit policy of `ask` still triggers review in Auto. A denial always wins.

| In Agent and Isolated | Auto behavior |
| --- | --- |
| Ordinary workspace reads and searches | Proceed under the existing read grants |
| Likely credential paths, including `.env`, SSH keys and credential stores | Review direct file reads, including `cat`. Bulk search skips those paths |
| New text files, documents and declared skill templates | Proceed for ordinary relative paths with exclusive creation |
| Exact text replacements and patches | Proceed for small reversible edits and larger edits to verified session creations. Review deletions, untracked edits and large replacements of existing work |
| Agent visual checks and text exports | Ask once per request unless a matching live permission exists. Offer a separate folder choice in Auto |
| Hidden files, keys, project instructions and selected startup files | Review writes, even on creation |
| `pwd`, `ls -la`, `cat`, `head`, `tail`, `wc -l`, `sed -n '1,20p'` | Answer with bounded workspace operations under the corresponding read grants |
| `rg --files`, `find . -type f`, simple `grep -n WORD FILE` or `rg -n WORD FILE` | Require the corresponding glob or search grant |
| `mkdir -p`, `touch`, `cp`, literal `echo`, `printf` or a quoted `cat` heredoc to a new file | Use the workspace create grant. Existing file destinations go to review |
| Literal host `command -v PROGRAM` or `which PROGRAM` | Look up up to 32 executable names on PATH without launching them |
| Literal inspection followed by one `head`, `tail` or `wc -l/-w/-c` filter | Filter the data in Elixir with the same read grants |
| Agent desktop metadata, directory listings, installed scripts and public variables | Use the session's inspection settings, described below |
| Agent `git status` on Linux | Use a read-only Bubblewrap mount with optional locks, project Git config, hooks and submodule checks disabled |
| Standalone Agent version and help checks on Linux | Review a single `--version` or `--help` argument in an empty sandbox |
| Supported Agent tests and scripts on Linux | Run tests automatically in a disposable copy. Review scripts within the same copy |
| Agent `mkdir` or `mkdir -p` below a configured output root | Review the single directory request. Approved directories persist outside the workspace |
| Recognized literal removals of system paths | Deny before execution, including when preceded by ordinary operations |
| Other shell requests, named host executables, background job starts and stops, workspace copies and persistent memory changes | Review before proceeding |

The built-in file readers also review likely credentials in Read mode, with `--workspace` alone and in SDK sessions. These checks use file and directory names. They cannot find secrets inside ordinary files. A headless team can read ordinary files and stops with `:approval_required` on a protected read. Rebuild the container worker when upgrading to include the search filter.

An automatic text replacement must have a saved original and nonblank old and new text. For existing work, the combined old and new text is limited to 8 KiB and the matches can cover at most half the trimmed original. Larger changes are eligible when the live undo records trace the exact current bytes back to a file created in this session, including a declared skill template. A missing record or intervening outside edit breaks that chain. The 256 KiB file limit and normal conflict and undo checks still apply.

For example, `mkdir -p notes && echo 'first draft' > notes/todo.md` can proceed automatically. If the request also removes an ordinary file, Norn asks about the entire command before creating the directory. A request can combine up to 32 simple commands with newlines, `;`, `&&` and `||`. File paths can be quoted, absolute within the workspace, or use `$PWD/` and host `$HOME/` prefixes. A selected skill can also expose declared files through its installation links. Unrecognized syntax and substitutions require human review. The literal removal check covers direct `rm`, `rmdir` and `unlink` operations on root and selected system paths such as `/etc` and `/usr`. Scripts can have arbitrary effects when granted host access.

Auto translates literal file operations into Norn operations without launching a shell. Results follow workspace limits and use simplified output such as type, mode, bytes and name for `ls -l`. An error never triggers an automatic fallback to Bash. Completed steps can remain after a later error. Tracked file creations appear in `/changes`. Undo leaves directories in place. Use trusted workspaces and keep secrets outside them.

Choose **Y** for Yes once, **N** for No, **A** for Always allow or **S** for Allow folder when offered, then press **Enter**. The default is No. The line clients also accept `yes`, `no`, `always` and `session`. Use PgUp and PgDn to inspect long requests in the TUI. Esc cancels the active turn. A pasted answer cannot approve a TUI request.

**Always allow** applies to the same tool with identical arguments and execution scope in this live session, including queued turns and other attached clients. A sandbox approval cannot authorize the host version. The exact same command can have different effects if a file or script changes. Use it only for commands you trust to repeat. Inspect counts with `/tools`. Changing approval mode or tool grants clears exceptions. Branches, forks, new sessions and journal recovery start without them. The journal records the decision source for auditing. It never restores authority from an old decision.

In Elixir, set `auto: false` on session creation or call `Norn.approvals(id, :ask)`, `:auto` or `:reset`. The snapshot exposes `auto`, `remembered` counts by tool and a permission value of `:auto` for tools evaluated per request. The session retains the original approval ID until a decision, cancellation, steering or timeout. Changing mode cannot resolve a pending request.

```sh
./norn tools --workspace . --write
./norn chat --profile developer --provider codex --model "$MODEL_ID" --workspace . \
  --instructions --skill /trusted/SKILL.md --write \
  --policy '{"create_file":"ask","apply_patch":"ask","replace_text":"ask","run_command":"deny"}'
```

- A workspace grants listing, text reads, literal search, numbered line ranges and Elixir/JSON syntax checks. Search inspects up to 5,000 paths and returns up to 100 matches. `--write` adds file creation, unique replacement and ordered exact edits applied together to one file. No changes are made if a patch fails to match.
- `--instructions` reads a trusted `AGENTS.md` from the explicit workspace root. `--skill` selects a named skill or a Markdown file. Each file is limited to 64 KiB. Neither option runs scripts.
- `--policy` accepts a JSON object of tool names mapped to `allow`, `deny` or `ask`. A specific name takes precedence over `*`. Policy cannot grant an absent tool. Standalone `--write` and `--shell` grants and their direct SDK equivalents retain their configured write and container shell access. Use Agent or Isolated for conditional edit and shell reviews. A headless local request denies an action that requires confirmation.
- For a service session, use `./norn sessions` to see pending approvals, then `./norn allow ID REQUEST`, `./norn deny ID REQUEST` or `./norn always ID REQUEST`. Use `./norn approvals ID reset` to clear exceptions. SDK observers receive `{:approval, key, name, args}` and call `Norn.decide(id, key, choice)` with `:allow`, `:deny` or `:always`.
- For MCP, point `--mcp` at a trusted JSON file containing an executable and arguments, such as `["/absolute/path/to/server", "--stdio"]`. Discovery **executes the server on the host**. Calls use a fresh stdio connection, with tool names prefixed by `mcp_`. MCP tools default to `ask`. This client supports tools, pagination and text results with a structured result fallback. It does not keep server state across calls.
- Native extensions can supply a `schema` using string keys. Norn checks object fields, required and optional properties, arrays, primitive types, enums and numeric ranges. It rejects undeclared fields by default. This is a subset of JSON Schema. Validate application-specific constraints in the tool.

### Local previews and exports

In local Agent mode, use **S** then **Enter** to accept the folder scope printed above a request. Only Auto offers this option. **A** still covers the exact request. **Y** runs it once. Review active folders in `/tools` or clear them with `/auto reset`. These permissions stay in the live session, including for attached clients. They never authorize arbitrary host scripts, screenshot pipelines or desktop launches.

For a socket session, inspect `./norn session info ID` and use `./norn grant ID REQUEST` only when the current ticket offers a suitable `grant`. SDK clients can inspect `Norn.info(id).approval.grant`, call `Norn.decide(id, request, :grant)` and list `Norn.info(id).folder_grants`. An absent grant or stale ticket cannot create an exception.

**Previews.** A preview permission covers local HTML and images in the displayed folder and its descendants. For example, a model can call `preview_page` with these arguments.

```json
{
  "path": "site/index.html",
  "fragment": "seed=1",
  "width": 390,
  "height": 844,
  "theme": "dark",
  "keys": ["Space", "ArrowLeft", "Enter"],
  "delay_ms": 600
}
```

The default asset root is the page's directory. Set `root` to a containing workspace directory if the page needs shared assets. A wider root needs its own permission. Use a dedicated site directory to limit exposure. Norn mounts up to 256 regular static files totaling 32 MiB, including nested HTML, styles, scripts, fonts and images. Hidden entries, symlinks and likely credential names are skipped. Any included content can affect the image sent to the model. Choose a trusted folder and an image-capable provider.

Use `view_image` with `{"path":"site/icon.svg","width":256,"height":256}` for an icon. It mounts just that image. Supported formats include PNG, JPEG, WebP, GIF and SVG. Both tools accept dimensions from 16 to 1920 pixels per axis. A page can receive up to 32 keys followed by up to 8 seconds of waiting within a 15-second process timeout. Theme sets the browser's light or dark color preference.

Each check uses a fresh Linux Bubblewrap environment without external networking, a host browser profile or persistent output. Install Bubblewrap, `prlimit`, `timeout`, Node at `/usr/bin/node` and Chromium under `/usr/lib/chromium` or `/usr/bin`. Chromium's own sandbox is disabled inside the outer sandbox. If isolation fails the tool returns an error. The browser loads a local file, so features requiring an HTTP server or a running desktop need separate checks.

Chromium uses its SwiftShader software renderer for WebGL where available. A successful screenshot alone does not verify that every script, asset or graphics feature loaded correctly.

The JPEG goes to the model as image input. The built-in model loop includes it on the next inference. Codex receives an image item in the active turn. Direct SDK invocations, events, journals and saved transcripts receive a text summary only. The provider can still retain data under its own terms.

**Exports.** `export_file` copies a workspace text file to a project subdirectory below an existing `directory_roots` entry. For example, `{"path":"site/index.html","destination":"~/Games/vibes/demo/index.html"}` can create the demo directory and file. An export permission covers the displayed pair of directories, with matching filenames and no subdirectory inheritance. A single literal Bash `cp` with eligible paths uses the same native operation in Auto.

Supported extensions are `.html`, `.htm`, `.css`, `.js`, `.mjs`, `.svg`, `.txt`, `.md`, `.csv`, `.json` and `.xml`. Each file must be ordinary UTF-8 text up to 256 KiB. Exports persist outside the workspace and have no undo receipt. First writes use exclusive creation. Updating a prior export requires matching its last recorded content in this live session. A reset, a change of permissions or a new session clears that evidence. An existing or changed destination is left intact.

### Local inspections and Linux isolation

Agent can handle these requests in Elixir. The settings are independent. Auto uses them for Bash operations. The export tool also checks `directory_roots`.

| Setting | Allowed operation | Default scope |
| --- | --- | --- |
| `variables` | Named `printenv` lookups, simple `echo` and `printf` data, and path prefixes subject to the same file checks | `LANG`, `TERM`, `XDG_CURRENT_DESKTOP`, `XDG_SESSION_TYPE`, `OMARCHY_GAME_VIBES_STUDIO`, `OMARCHY_PATH` |
| `roots` | Check a specific path with `ls -ld` or `test -e/-f/-d` | `~/Games/vibes`, `~/.local/share/omarchy`, `/usr/share`, `/usr/bin` |
| `list_roots` | List names and metadata, including hidden names with `ls -la` | `~/Games/vibes`, `/usr/share`, `/usr/bin` |
| `program_roots` | Read installed scripts with literal commands such as `cat`, `head` and `sed -n '1,20p'` | `/usr/share`, `/usr/bin` |
| `directory_roots` | Submit a single new directory or a bounded file export for review below an existing output root | `~/Games/vibes` |

An `ls -l` or `ls -ld` listing can report the final symlink itself without following it. Linked parents still stop the lookup.

For example, `mkdir -p ~/Games/vibes/driftfall` can go to the reviewer if `~/Games/vibes` already exists and the session has the workspace create grant. Norn checks each component before review and again before creating the directory. Linked, hidden, sensitive and parent-relative paths are excluded. The operation can create missing subdirectories with `-p`. It cannot write files, replace contents or execute shell code. New directories survive the session and have no undo receipt.

Installed scripts must be regular text files up to 256 KiB, readable and executable by everyone, with no group or other write permission. Norn accepts one final symlink if both paths are inside configured program directories. It checks the target again before reading. Hidden paths, likely credential files, linked parents and chained links are excluded. The command output limit remains 64 KiB. This grant permits neither executing a script nor redirecting it into a file.

An unset variable, a missing program or a missing path in a listing or existence check is a normal result. The tool reports the nonzero exit status and respects `&&` and `||`. Failed file reads still report errors. The terminal groups consecutive lookups and successful model commands. Ctrl-O or `/details` expands the groups, code blocks and the 12 most recent long command results in the current view. Direct commands, nonzero exits, failures and approvals remain separate. These display choices leave the session history, tool results and permission policy unchanged.

Replace the defaults in your private runtime configuration or pass the inner map as `:inspection` in Elixir. Custom settings require `variables` and `roots`. Omitted `list_roots`, `program_roots` and `directory_roots` default to empty lists, so existing custom policies keep their scope. Set `variables` and `roots` to empty lists and omit the optional keys to disable these extra permissions. Only include values, names and scripts you are comfortable sending to the main provider.

```json
{
  "defaults": {
    "inspection": {
      "variables": ["LANG", "DOCUMENT_TEMPLATES"],
      "roots": ["~/Documents/templates"],
      "list_roots": ["~/Documents/templates"],
      "program_roots": ["/usr/bin"],
      "directory_roots": ["~/Documents/exports"]
    }
  }
}
```

Linux isolation uses the system copies of `bwrap`, `prlimit` and `timeout` in `/usr/bin`. It needs working unprivileged user and network namespaces. The sandbox starts with a clean environment, read-only system programs and libraries, private temporary space and no external network. A sandbox error ends the operation. Norn never retries the program on the host automatically.

- **Version and help** requests such as `node --version` or `python3 --help` use the executable selected by PATH. A standalone runtime outside `/usr/bin` is mounted individually. Norn rechecks the executable before launch. The project and host home directory are absent from the sandbox. Programs that need adjacent resources may fail.
- **Git status** needs a regular checkout with a `.git` directory in the workspace root. It can show file names, including hidden files. It hides local Git configuration and omits submodules, so results can differ from your interactive Git setup. Linked worktrees and missing isolation tools return an error. Earlier inspection results are preserved.
- **Tests** run automatically for exact commands such as `python3 -m unittest`, `python3 -m pytest`, `node --test`, `npm test` and `mix test` when the program and sandbox tools are installed under `/usr/bin`. Each run gets a temporary project copy. Changes disappear when the command exits. Host environment variables, home-directory runtime managers, dotfiles, symlinks, likely credentials and directories named `node_modules`, `_build`, `deps` or `target` are omitted. Tests relying on those resources may fail. Ordinary files can still contain secrets. Keep sensitive material out of the workspace.
- **Scripts** such as `python3 report.py`, `node check.js`, `bash verify.sh`, `make check` and `npm run lint` can use the same copy with approval. Only standalone invocations with simple arguments qualify. The copy is limited to 2,048 files, 64 MiB and a bounded mount argument list. The normal 15-second deadline and 64 KiB output limit apply. For persistent results, use workspace tools or explicitly review a host action.

If the sandbox or requested test or script runner is absent, Norn leaves that command for explicit host approval. Check the prompt for **HOST Bash** versus **Sandbox**. Review commands carefully, especially in Ask mode, where Norn asks about the original command. Run `mix test --include bubblewrap test/sandbox_test.exs` for local isolation checks.

### AI reviewer

New Agent sessions opened through the CLI or TUI use the selected model in `enforce` mode by default. Norn starts a separate request only for an eligible model proposal. Direct `norn tool` calls remain offline by default. Explicitly choosing a reviewer also covers direct requests and defaults to `observe` for compatibility.

```sh
# Disable extra requests and decide eligible proposals yourself
./norn tui --reviewer off

# See recommendations and decide yourself
./norn tui --review-mode observe

# Select an independent provider and model
./norn tui --reviewer "openrouter/$REVIEW_MODEL" --review-mode enforce --review-timeout 10000
```

The reviewer receives the literal command, its scope, the current user prompt with delivered corrections, and selected skill names when present. Direct tool invocations use a short description. The review request excludes previous turns, skill bodies, attachments, tool results and tool grants. **The command and prompt can themselves contain private data.** Each review can consume credits, including in observation mode. Reported usage counts toward session budgets.

Only `isolated_query`, `disposable_copy` scripts and `output_directory` actions qualify. Routine inspections, test commands, explicit policies, remembered grants, ordinary edits and host escalations bypass review. A reviewer cannot authorize unrestricted Bash or remember an approval. In `observe` mode, a recommendation always waits for a human decision. In `enforce` mode, a clear approval can execute the bound plan once and a rejection skips it. Uncertain, malformed, unavailable or late results ask you. The default review timeout is 15 seconds. Issues with budget or task text over 4,096 bytes skip model review and ask you directly. The optional turn deadline continues to apply.

Use `/decisions` to inspect the latest 50 decisions in a live session. The journal records decisions for persistent sessions. Direct Elixir SDK sessions remain opt-in. Pass `reviewer: :auto` for CLI behavior, or choose `reviewer: "current"` or a model adapter with `review_mode: :observe` or `:enforce` and optionally `review_timeout: 15_000`. The snapshot includes `reviewer`, `reviewing`, `decisions` and the pending approval's `scope` and `reason`. Connected clients receive `{:review_started, name, mode}` and the existing approval events.

### Installed skills

The CLI indexes the names and descriptions of installed skills at session creation. Preview a match without invoking a model or executing a command.

```sh
./norn skills list
./norn skills match "Move my Omarchy bar to the bottom"
./norn skills match "How do I adjust Hyprland window gaps?"
./norn ask --provider codex --model "$MODEL_ID" "Explain how to move my Omarchy bar"
./norn chat --provider codex --model "$MODEL_ID" --skill omarchy
```

- Personal skill roots are `~/.norn/skills`, `~/.agents/skills`, `~/.codex/skills` and `~/.claude/skills` in precedence order. An entry is a direct child directory containing `SKILL.md`. If multiple roots supply the same name, the first wins. User skill directories can be symlinks to installed packages. Hidden directories are skipped.
- To trust project instructions, add `--project-skills`. This gives `.agents/skills` in the explicit workspace or current directory priority. Project skill directories must be real directories. Only enable this for projects you trust. Use `skill_dirs` in the JSON defaults or a profile to replace the personal search roots with a list of absolute paths.
- The front matter must contain a name and description. The reader supports plain or quoted scalars and indented descriptions using `>` or `|`. The header must end within the first 8 KiB. `disable-model-invocation: true` makes a skill manual. Each instruction file or guide is limited to 64 KiB of UTF-8 text.
- A local keyword match selects at most one automatic skill per prompt, favoring an exact name. Pin one or more skills by repeating `--skill NAME` or `--skill /path/to/SKILL.md`. Pinning named skills replaces automatic selection. Plain Markdown files supplied explicitly still work as static instructions. Use `--no-skills` to disable automatic selection or `/skills` to list indexed names during local chat.
- Matched instructions and at most one relevant linked guide go to the provider for that turn. A backtick-quoted installed skill name or a Markdown link to `../NAME/SKILL.md` can expose that skill through `read_skill_resource`. Resolution uses the trusted index, skips manual entries, deduplicates cycles and stops at eight additional skills. Request `SKILL.md` with the linked skill name.
- A declared relative Markdown link or backtick-quoted text asset such as `template.html` can be read from the skill directory. Norn supports selected text, source and markup formats up to 64 KiB. Absolute paths, hidden components, traversal and internal symlinks are refused. `copy_skill_asset` needs file creation access, respects the resource and creation policies and never overwrites or executes the asset.
- A `skills_selected` event records names and chosen guides. Automatic instruction text is transient. Explicitly requested tool results, user messages and model responses may still contain guide text in the journal. Use `--ephemeral` for private local work. Reopen a service session with `session open` to select skills again after recovery. For the Elixir SDK, opt in with `Norn.session(model: model, skills: :auto)` or pass the catalog returned by `Norn.Skills.configure/1`.

### Approved host commands

By default a skill can give advice without changing your computer. To let it propose calls to a specific installed program, open a trusted local session.

```sh
./norn chat --provider codex --model "$MODEL_ID" --skill omarchy --host-command omarchy
```

Repeat `--host-command PROGRAM` to grant additional executables. The program resolves to an absolute path at session creation. Norn shows the program and argument list during review. Yes approves once. Always allow remembers the exact executable and arguments in this live session. An `allow` policy alone still requires review. Non-interactive one-shot requests deny approval prompts.

**Host programs run with your OS permissions in your home directory.** They can access files, other programs, desktop services and the network. The workspace boundary does not constrain them. Choose trusted commands, inspect every argument and avoid approving shell interpreters or programs that accept arbitrary scripts. A single program can perform many actions. Sensitive arguments and captured output may enter the transcript. The tool passes arguments directly, without shell interpolation, using GNU `timeout` for a 15-second deadline. Output is limited to 64 KiB. A cancellation or timeout cannot undo a completed action. The tool is unavailable in container and `--share` sessions. Workspace forks and journal recovery drop the grant.

### Documents and images

```sh
./norn chat --provider codex --model "$MODEL_ID" --profile writer --workspace /trusted/drafts --write --approve
./norn ask --provider codex --model "$MODEL_ID" --image chart.png "Describe this chart"
```

Use `--documents` for a trusted local directory. Document tools require Python 3 with the standard library. PDF extraction also requires `pdftotext`. The local helper reads up to 8 MiB per file and returns up to 50,000 characters. PDF text is limited to the first 30 pages. Scanned pages require separate OCR. DOCX paragraphs and XLSX cell values are extracted as text. Spreadsheet formulas are never evaluated.

`--write` with `--documents` adds creation of plain DOCX paragraphs or a single-sheet XLSX from CSV, using literal text cells. `verify_artifact` parses the file and returns its byte count and SHA256. Check formatting and facts separately. Rich template editing is outside these tools.

`--image` sends one PNG or JPEG up to 4 MiB to a vision-capable model on the first turn. The image bytes are omitted from history. Resuming the transcript requires reattaching any image you still need.

## Profiles and budgets

Place personal defaults in `$NORN_HOME/config.json`. Use `./norn start` then `./norn stop` to initialize the private directory. Pick a model returned by `./norn models PROVIDER`.

```json
{
  "defaults": {"provider": "codex", "model": "MODEL_ID", "context_bytes": 196608},
  "profiles": {
    "editor": {"system": "Review for clarity and factual support.", "documents": true}
  }
}
```

The built-in profiles are `developer`, `writer` and `analyst`. Custom profile values override defaults. CLI flags take precedence. Keep credentials in the [provider's designated storage](PROVIDERS.md). Avoid granting writes or shell access globally.

`/context` shows the latest working transcript size, shortened results, omitted messages and session budgets. In service mode run `./norn context ID`. The SDK exposes the same report as `Norn.info(id, history: :none).context` and sends `{:context, report}` before each model step. A report is available after the first input fits. It survives journal recovery. The TUI header shows the percentage when at least 80% of the byte budget is in use.

`--context-bytes` defaults to 196608. It measures the encoded JSON of Norn's portable messages, including attached text. Image data, provider-specific replay blocks and tool schemas are separate. Provider token counts can differ. Norn keeps instructions, the active request, corrections and tool call IDs together. Large tool results share the remaining space and carry a clipping notice. When needed Norn omits older turns as units and includes brief dialogue excerpts if they fit. The original history stays intact. If the required text alone is too large, remove attachments or use a shorter prompt.

`--max-tokens` and `--max-cost` check reported cumulative tokens and USD cost before each subsequent model call. A single call can cross the limit. If a required measurement is missing, Norn blocks the next call. Each session has its own counters. Codex manages its internal loop and reports usage at turn boundaries. `--max-steps` limits Norn-managed loops, defaulting to 12.

`--idle-timeout MS` defaults to 360000 milliseconds without progress. Streaming text, agent progress and tool events renew this limit. It pauses during approval and restarts when you answer. Use `--timeout MS` for an optional hard limit that includes review time. The SDK options are `:idle_timeout` and `:timeout`. A fresh continuation treats the old 360000 ms default as an idle limit. In-place recovery preserves old hard limits. Provider setup and individual tools have separate limits. Interrupting local work cannot guarantee an upstream service stopped billing.

## Delegate and coordinate

`--delegate` grants an agent the ability to send a self-contained message to a fresh, tool-free session on its model. This can consume extra model calls. The child does not see its parent's transcript or workspace. Use a policy to request approval for `delegate`.

For a planned workflow, edit [examples/team.json](examples/team.json) and run `./norn team examples/team.json`. This runs three jobs with a real provider. The two independent jobs can run concurrently. Only the editor sees the two results. Use trusted plan files. Each job may override `provider`, `model` and `system`. The plan's top-level `options` select shared workspace grants. Jobs requiring interactive approval are rejected. Each job uses separate accounting.

The SDK provides `Norn.Team.run/2` with per-job session options for private or shared environments. The scheduler validates the graph, providers and effective grants before dispatch. It accepts 1–32 jobs and 1–8 simultaneous workers. Each dependent job can start as soon as its own inputs are ready and a slot is free. Inputs are limited to 128 KiB per receiving job. A failure stops the group, including outstanding siblings. Dispatched operations can still finish.

Use `timeout_ms` at the top level of a plan for an overall deadline. The SDK equivalent is `timeout:` in milliseconds on the team. A job's own timeout still applies.

~~~elixir
jobs = [
  %{id: "outline", prompt: "Draft an outline", options: [model: model]},
  %{id: "review", prompt: "Review the outline", depends_on: ["outline"], options: [model: model]}
]
{:ok, task} = Norn.Team.async(jobs, max_concurrency: 2, timeout: 120_000, notify: self())
# Optionally call Norn.Team.cancel(task) while work is under way.
result = Task.await(task, :infinity)
~~~

An optional observer receives `{:norn_team, task_pid, event}` with events such as `{:started, job_id, session_id}`, `{:finished, job_id}`, `:complete` or `{:stopped, reason}`. Intermediate answers stay with the coordinator and their named dependants. The caller receives all results on success. A caller exit stops its coordinator. Workers monitor the coordinator and close even if it crashes. For independent SDK sessions, `Norn.session(model: model, owner: self())` opts into the same lifetime rule. Ordinary sessions continue after callers disconnect.
